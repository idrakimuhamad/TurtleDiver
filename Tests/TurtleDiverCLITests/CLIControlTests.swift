import XCTest
@testable import TurtleDiverCLIKit
import TurtleDiverSystem

/// The app-mediated commands, exercised with spies in place of the control
/// transport and the MCP server. Nothing here starts a process, reads a setting,
/// touches a Keychain item, or talks to a VPN, Tailscale or launchd.
///
/// Every dispatch below injects both `send` and `serve` (the helper requires
/// `send`), so the production defaults — `AppControlClient.send` and
/// `MCPStdioServer.run` — are never reached from this file.
final class CLIControlTests: XCTestCase {

    private func output(json: Bool = false) -> Output {
        Output(json: json, quiet: true, out: .nullDevice, err: .nullDevice)
    }

    private func dispatch(
        _ parsed: ParsedCommandLine,
        send: @escaping (AppOperation) -> AppReply,
        serve: ((AppOperation) -> AppReply) -> CLIExitCode = { _ in .ok }
    ) throws -> CLIExitCode {
        try TurtleDiverCLI.dispatch(
            parsed,
            output: output(),
            send: send,
            serve: serve
        )
    }

    // MARK: - Parsing

    func testParserProducesTheBareMCPCommand() throws {
        let mcp = try ParsedCommandLine.parse(["mcp"])
        XCTAssertEqual(mcp.command, "mcp")
        XCTAssertTrue(mcp.positional.isEmpty)
        XCTAssertTrue(mcp.options.isEmpty)
        XCTAssertTrue(mcp.switches.isEmpty)
    }

    func testUnknownControlOptionIsNotEchoed() {
        let marker = "SENTINEL-option"
        XCTAssertThrowsError(try ParsedCommandLine.parse(["vpn", "connect", "--\(marker)"])) { error in
            let failure = error as? CLIFailure
            XCTAssertEqual(failure?.code, .usage)
            XCTAssertFalse(failure?.message.contains(marker) ?? true)
        }
    }

    func testUnknownInlineControlOptionIsNotEchoed() throws {
        // The parser accepts `--anything=value` as an option; the control
        // command's own validation is what refuses it, and that message must
        // not repeat the caller's option name either.
        let marker = "SENTINEL-inline"
        let parsed = try ParsedCommandLine.parse(["vpn", "connect", "--\(marker)=1"])
        XCTAssertThrowsError(try dispatch(parsed, send: { _ in AppReply(.accepted) })) { error in
            let failure = error as? CLIFailure
            XCTAssertEqual(failure?.code, .usage)
            XCTAssertFalse(failure?.message.contains(marker) ?? true)
        }
    }

    func testControlCommandRefusesAKnownButForeignOption() throws {
        // `--timeout` is a real connect option, but not a control one: the app's
        // contract has no arguments, so accepting it would be a lie.
        let parsed = try ParsedCommandLine.parse(["vpn", "connect", "--timeout", "5"])
        var called = false
        XCTAssertThrowsError(try dispatch(parsed, send: { _ in
            called = true
            return AppReply(.accepted)
        })) { error in
            XCTAssertEqual((error as? CLIFailure)?.code, .usage)
        }
        XCTAssertFalse(called)
    }

    // MARK: - Dispatch

    func testEachControlSubcommandSendsExactlyItsOperation() throws {
        let cases: [(ParsedCommandLine, AppOperation)] = [
            (ParsedCommandLine(command: "vpn", positional: ["connect"]), .vpnConnect),
            (ParsedCommandLine(command: "vpn", positional: ["disconnect"]), .vpnDisconnect),
            (ParsedCommandLine(command: "vpn", positional: ["status"]), .vpnStatus),
            (ParsedCommandLine(command: "remote", positional: ["enable"]), .remoteEnable),
            (ParsedCommandLine(command: "remote", positional: ["disable"]), .remoteDisable),
            (ParsedCommandLine(command: "remote", positional: ["status"]), .remoteStatus),
            (ParsedCommandLine(command: "diagnostics", positional: ["run"]), .diagnosticsRun),
        ]

        for (parsed, expected) in cases {
            var calls: [AppOperation] = []
            let exit = try dispatch(parsed, send: { operation in
                calls.append(operation)
                return AppReply(.status)
            })
            XCTAssertEqual(calls, [expected], "\(parsed)")
            XCTAssertEqual(exit, .ok, "\(parsed)")
        }
    }

    func testEveryOutcomeHasAStableExitCode() throws {
        let cases: [(AppReply.Outcome, CLIExitCode)] = [
            (.status, .ok),
            (.accepted, .ok),
            (.unchanged, .ok),
            (.denied, .needsApproval),
            (.unavailable, .notConfigured),
            (.untrusted, .needsApproval),
            (.timeout, .timedOut),
            (.busy, .failure),
            (.failed, .failure),
            (.invalid, .failure),
        ]

        for (outcome, expected) in cases {
            let exit = try dispatch(
                ParsedCommandLine(command: "vpn", positional: ["status"]),
                send: { _ in AppReply(outcome) }
            )
            XCTAssertEqual(exit, expected, "\(outcome)")
        }
    }

    func testUnavailableDoesNotFallBackToAStandaloneAttempt() throws {
        var calls = 0
        let exit = try dispatch(
            ParsedCommandLine(command: "vpn", positional: ["connect"]),
            send: { _ in
                calls += 1
                return AppReply(.unavailable)
            }
        )
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(exit, .notConfigured)
    }

    func testBareMCPStartsTheServerWithoutTouchingTheTransport() throws {
        var sent = false
        var served = false
        let exit = try dispatch(
            ParsedCommandLine(command: "mcp"),
            send: { _ in
                sent = true
                return AppReply(.status)
            },
            serve: { _ in
                served = true
                return .ok
            }
        )
        XCTAssertEqual(exit, .ok)
        XCTAssertTrue(served)
        XCTAssertFalse(sent)
    }

    // MARK: - Strict input

    func testControlRefusesExtraInputWithoutCallingTheApp() {
        let cases: [ParsedCommandLine] = [
            ParsedCommandLine(command: "vpn", positional: []),
            ParsedCommandLine(command: "vpn", positional: ["connect", "now"]),
            ParsedCommandLine(command: "vpn", positional: ["reboot"]),
            ParsedCommandLine(command: "vpn", positional: ["connect"], options: ["profile": "Work"]),
            ParsedCommandLine(command: "remote", positional: ["enable", "now"]),
            ParsedCommandLine(command: "remote", positional: ["on"]),
            ParsedCommandLine(command: "remote", positional: ["enable"], switches: ["force"]),
            ParsedCommandLine(command: "diagnostics", positional: []),
            ParsedCommandLine(command: "diagnostics", positional: ["run", "now"]),
            ParsedCommandLine(command: "mcp", positional: ["stdio"]),
            ParsedCommandLine(command: "mcp", positional: ["stdio", "extra"]),
            ParsedCommandLine(command: "mcp", positional: ["extra"]),
            ParsedCommandLine(command: "mcp", switches: ["json"]),
            ParsedCommandLine(command: "mcp", options: ["profile": "Work"]),
        ]

        for parsed in cases {
            var sent = false
            var served = false
            XCTAssertThrowsError(
                try dispatch(
                    parsed,
                    send: { _ in
                        sent = true
                        return AppReply(.accepted)
                    },
                    serve: { _ in
                        served = true
                        return .ok
                    }
                ),
                "\(parsed)"
            ) { error in
                XCTAssertEqual((error as? CLIFailure)?.code, .usage, "\(parsed)")
            }
            XCTAssertFalse(sent, "\(parsed)")
            XCTAssertFalse(served, "\(parsed)")
        }
    }

    func testJSONAndQuietAreTheOnlyControlSwitches() throws {
        var calls = 0
        let exit = try dispatch(
            ParsedCommandLine(
                command: "remote",
                positional: ["status"],
                switches: ["json", "quiet"]
            ),
            send: { _ in
                calls += 1
                return AppReply(.status, remote: .ready)
            }
        )
        XCTAssertEqual(exit, .ok)
        XCTAssertEqual(calls, 1)
    }

    // MARK: - Help

    func testHelpListsTheBareMCPCommandAndTheAllSevenApprovalRule() {
        let help = TurtleDiverCLI.usageText
        // Prose assertions ignore the help text's line wrapping; the raw
        // command and newline assertions below stay exact.
        let prose = help.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")

        XCTAssertTrue(help.contains("turtlediver vpn connect|disconnect|status"))
        XCTAssertTrue(help.contains("turtlediver remote enable|disable|status"))
        XCTAssertTrue(help.contains("turtlediver diagnostics run"))
        XCTAssertTrue(help.contains("turtlediver mcp\n"))
        XCTAssertFalse(help.contains("turtlediver mcp stdio"))

        XCTAssertTrue(prose.contains("prompts for all seven"))
        XCTAssertTrue(prose.contains("even when the"))
        XCTAssertTrue(prose.contains("do not poll"))
        XCTAssertTrue(prose.contains("signed caller"))
        XCTAssertTrue(prose.contains("session grant"))
        XCTAssertTrue(prose.contains("approval"))
        XCTAssertTrue(prose.contains("never fall back"))
        XCTAssertTrue(prose.contains("notifications/initialized"))

        XCTAssertTrue(prose.contains("automation_pair"))
        XCTAssertTrue(prose.contains("MCP-only"))
        XCTAssertTrue(prose.contains("LOCAL Settings"))
        XCTAssertTrue(prose.contains("no alert opens automatically"))
        XCTAssertTrue(prose.contains("select only the subset"))
        XCTAssertTrue(prose.contains("returns busy"))
        XCTAssertTrue(prose.contains("vpn_status, vpn_connect"))
        XCTAssertTrue(prose.contains("vpn_disconnect"))
        XCTAssertTrue(prose.contains("never a credential"))
        XCTAssertTrue(prose.contains("remote access or diagnostics"))
        XCTAssertTrue(prose.contains("fails closed"))
        XCTAssertTrue(prose.contains("never replaced silently"))
        XCTAssertTrue(prose.contains("created once per MCP"))
        XCTAssertTrue(prose.contains("closed when the session ends"))
    }

    func testHelpCommandAndControlHelpDoNotCallTheApp() throws {
        var sent = false
        var served = false
        let exit = try dispatch(
            ParsedCommandLine(command: "help"),
            send: { _ in
                sent = true
                return AppReply(.status)
            },
            serve: { _ in
                served = true
                return .ok
            }
        )
        XCTAssertEqual(exit, .ok)
        XCTAssertFalse(sent)
        XCTAssertFalse(served)

        sent = false
        served = false
        let controlHelp = try dispatch(
            ParsedCommandLine(command: "vpn", positional: ["connect"], switches: ["help"]),
            send: { _ in
                sent = true
                return AppReply(.accepted)
            },
            serve: { _ in
                served = true
                return .ok
            }
        )
        XCTAssertEqual(controlHelp, .ok)
        XCTAssertFalse(sent)
        XCTAssertFalse(served)
    }

    // MARK: - Output

    func testSnapshotCarriesOnlySanitizedFields() {
        let presentation = ControlPresentation(
            operation: .diagnosticsRun,
            reply: AppReply(.status, vpn: .connected, remote: .ready, enabled: true)
        )

        XCTAssertEqual(
            Set(presentation.jsonObject.keys),
            Set(["ok", "outcome", "vpn", "remote", "enabled", "exitCode"])
        )
        XCTAssertEqual(presentation.jsonObject["ok"] as? Bool, true)
        XCTAssertEqual(presentation.jsonObject["outcome"] as? String, "status")
        XCTAssertEqual(presentation.jsonObject["vpn"] as? String, "connected")
        XCTAssertEqual(presentation.jsonObject["remote"] as? String, "ready")
        XCTAssertEqual(presentation.jsonObject["enabled"] as? Bool, true)
        XCTAssertEqual(presentation.jsonObject["exitCode"] as? Int, 0)

        XCTAssertEqual(presentation.humanLines, [
            "diagnostics run: status",
            "vpn: connected",
            "remote: ready",
            "enabled: true",
        ])
    }

    func testAcceptedTellsTheCallerNotToPoll() {
        let presentation = ControlPresentation(
            operation: .vpnConnect,
            reply: AppReply(.accepted, vpn: .connecting)
        )

        XCTAssertTrue(presentation.humanLines.contains { $0.contains("do not poll") })
        XCTAssertTrue(presentation.humanLines.contains { $0.contains("prompts the user") })
    }

    func testMissingFieldsAreNullAndDenialAddsAFixedSentence() {
        let presentation = ControlPresentation(operation: .vpnConnect, reply: AppReply(.denied))

        XCTAssertNotNil(presentation.jsonObject["vpn"] as? NSNull)
        XCTAssertNotNil(presentation.jsonObject["remote"] as? NSNull)
        XCTAssertNotNil(presentation.jsonObject["enabled"] as? NSNull)
        XCTAssertEqual(presentation.jsonObject["ok"] as? Bool, false)
        XCTAssertEqual(presentation.jsonObject["exitCode"] as? Int, 6)
        XCTAssertEqual(
            presentation.jsonObject["error"] as? String,
            "the app did not approve this request"
        )
        XCTAssertEqual(presentation.jsonObject["code"] as? String, "approval required")

        XCTAssertEqual(presentation.humanLines, [
            "vpn connect: denied",
            "the app did not approve this request",
        ])
    }

    func testUntrustedIsAnApprovalExitNotASuccess() {
        XCTAssertFalse(ControlExitMap.succeeded(.untrusted))
        XCTAssertEqual(ControlExitMap.code(for: .untrusted), .needsApproval)
    }

    func testJSONModeWritesOneDocumentToStandardOut() throws {
        let out = Pipe()
        let err = Pipe()
        let output = Output(
            json: true,
            quiet: false,
            out: out.fileHandleForWriting,
            err: err.fileHandleForWriting
        )

        let exit = try TurtleDiverCLI.dispatch(
            ParsedCommandLine(command: "vpn", positional: ["status"], switches: ["json"]),
            output: output,
            send: { _ in AppReply(.status, vpn: .connected) },
            serve: { _ in .ok }
        )
        XCTAssertEqual(exit, .ok)

        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(text.split(separator: "\n").count, 1)
        let json = try JSONSerialization.jsonObject(with: data)
        let object = try XCTUnwrap(json as? [String: Any])
        XCTAssertEqual(object["outcome"] as? String, "status")
        XCTAssertEqual(object["vpn"] as? String, "connected")
        XCTAssertEqual(object["exitCode"] as? Int, 0)
    }
}
