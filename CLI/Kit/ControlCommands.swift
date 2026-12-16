import Foundation
import TurtleDiverSystem

/// The app-mediated commands: `vpn`, `remote` and `diagnostics`.
///
/// These are deliberately not drivers. Every one is a single `AppOperation`
/// sent to the running app, and the app decides whether the caller is trusted,
/// whether it holds a session grant, and whether the user approved the request.
/// The app prompts for **all seven** operations, including `vpn status`,
/// `remote status`, `diagnostics run`, and even when the answer is `unchanged`.
/// There is no path from here to `TunnelStatus`, the settings files, the
/// Keychain or the tunnel agent: a reply of `unavailable` means the app is not
/// there, not that this process should try a standalone connect.
enum ControlCommands {

    /// Only the global output switches. A control command takes no value
    /// options and no other switch: `vpn connect --timeout 5` is not a smaller
    /// request, it is a different one, and the app's contract does not have it.
    static let allowedSwitches: Set<String> = ["json", "quiet"]

    static func vpn(
        _ parsed: ParsedCommandLine,
        output: Output,
        send: (AppOperation) -> AppReply
    ) throws -> CLIExitCode {
        let operation = try operation(
            parsed,
            subcommands: [
                "connect": .vpnConnect,
                "disconnect": .vpnDisconnect,
                "status": .vpnStatus,
            ],
            usage: "usage: turtlediver vpn connect|disconnect|status [--json]"
        )
        return run(operation, output: output, send: send)
    }

    static func remote(
        _ parsed: ParsedCommandLine,
        output: Output,
        send: (AppOperation) -> AppReply
    ) throws -> CLIExitCode {
        let operation = try operation(
            parsed,
            subcommands: [
                "enable": .remoteEnable,
                "disable": .remoteDisable,
                "status": .remoteStatus,
            ],
            usage: "usage: turtlediver remote enable|disable|status [--json]"
        )
        return run(operation, output: output, send: send)
    }

    static func diagnostics(
        _ parsed: ParsedCommandLine,
        output: Output,
        send: (AppOperation) -> AppReply
    ) throws -> CLIExitCode {
        let operation = try operation(
            parsed,
            subcommands: ["run": .diagnosticsRun],
            usage: "usage: turtlediver diagnostics run [--json]"
        )
        return run(operation, output: output, send: send)
    }

    /// One operation, one reply, one document. The exit code is the mapped
    /// outcome, not `0` with a warning: a script matches on it.
    static func run(
        _ operation: AppOperation,
        output: Output,
        send: (AppOperation) -> AppReply
    ) -> CLIExitCode {
        let presentation = ControlPresentation(operation: operation, reply: send(operation))
        output.report(presentation.jsonObject, presentation.humanLines)
        return presentation.exitCode
    }

    /// Exactly one known subcommand and nothing else. Extra positionals, value
    /// options, and non-global switches are refused before `send` is reached, so
    /// a mistyped command never becomes a request the app has to deny.
    static func operation(
        _ parsed: ParsedCommandLine,
        subcommands: [String: AppOperation],
        usage: String
    ) throws -> AppOperation {
        guard parsed.positional.count == 1,
              let name = parsed.positional.first,
              let operation = subcommands[name] else {
            throw CLIFailure.usage(usage)
        }
        guard parsed.options.isEmpty,
              parsed.switches.subtracting(allowedSwitches).isEmpty else {
            throw CLIFailure.usage(usage + " — this command takes no extra input or options")
        }
        return operation
    }

    /// `turtlediver mcp`: the bare command. Stdio is the only transport and is
    /// implied, so no positional, option or switch is accepted — in particular
    /// a `stdio` positional is extra input.
    ///
    /// `serve` exists so the command can be tested without a terminal or stdin;
    /// production uses `MCPStdioServer.run` with the same `send` the CLI uses.
    static func mcp(
        _ parsed: ParsedCommandLine,
        send: @escaping (AppOperation) -> AppReply,
        serve: ((AppOperation) -> AppReply) -> CLIExitCode = { MCPStdioServer.run(ask: $0) }
    ) throws -> CLIExitCode {
        guard parsed.positional.isEmpty else {
            throw CLIFailure.usage("usage: turtlediver mcp")
        }
        guard parsed.options.isEmpty, parsed.switches.isEmpty else {
            throw CLIFailure.usage("`turtlediver mcp` takes no options or extra input")
        }
        return serve(send)
    }
}

/// The outcome → exit-code mapping, in one table.
///
/// `status`, `accepted` and `unchanged` are success: an accepted request is
/// asynchronous, and an unchanged one is the idempotent answer an unconditional
/// caller needs. `denied` and `untrusted` are both "no grant, ask the user";
/// `unavailable` is "the app or its control channel is not there"; the rest are
/// failures, with `timeout` matching the CLI's existing code.
enum ControlExitMap {
    static func succeeded(_ outcome: AppReply.Outcome) -> Bool {
        switch outcome {
        case .status, .accepted, .unchanged: return true
        case .denied, .unavailable, .untrusted, .timeout, .busy, .failed, .invalid: return false
        }
    }

    static func code(for outcome: AppReply.Outcome) -> CLIExitCode {
        switch outcome {
        case .status, .accepted, .unchanged: return .ok
        case .denied, .untrusted: return .needsApproval
        case .unavailable: return .notConfigured
        case .timeout: return .timedOut
        case .busy, .failed, .invalid: return .failure
        }
    }

    /// A fixed sentence from this tool, never text from the app or the caller.
    /// `--json` gets it as `error`; a person gets it as the last line.
    static func message(for outcome: AppReply.Outcome) -> String {
        switch outcome {
        case .status, .accepted, .unchanged: return "success"
        case .denied: return "the app did not approve this request"
        case .unavailable: return "the app's control channel is not available"
        case .untrusted: return "the CLI could not verify the signing identity of the app or CLI"
        case .timeout: return "the app did not answer in time"
        case .busy: return "the app is busy; try again"
        case .failed: return "the app reported that the operation failed"
        case .invalid: return "the app rejected the request as invalid"
        }
    }
}

/// What both output shapes say, derived once from the reply.
///
/// The snapshot is deliberately limited to the three fields the reply carries,
/// and each is rendered as one of this project's own enum raw values or a
/// boolean. No string from the app or the caller can reach a terminal or a JSON
/// document through this type. The one extra line is this tool's own fixed
/// `accepted` guidance: the app prompts for every status call, so polling would
/// turn one approval into several.
struct ControlPresentation {
    let operation: AppOperation
    let reply: AppReply

    var exitCode: CLIExitCode { ControlExitMap.code(for: reply.outcome) }
    var succeeded: Bool { ControlExitMap.succeeded(reply.outcome) }
    var label: String { operation.rawValue.replacingOccurrences(of: "_", with: " ") }

    var humanLines: [String] {
        var lines = ["\(label): \(reply.outcome.rawValue)"]
        if let vpn = reply.vpn { lines.append("vpn: \(vpn.rawValue)") }
        if let remote = reply.remote { lines.append("remote: \(remote.rawValue)") }
        if let enabled = reply.enabled { lines.append("enabled: \(enabled ? "true" : "false")") }
        if reply.outcome == .accepted {
            lines.append(
                "the app took the request; do not poll automatically — report the outcome and let the user ask for status (a one-shot status call prompts the user)"
            )
        }
        if !succeeded { lines.append(ControlExitMap.message(for: reply.outcome)) }
        return lines
    }

    /// Also what MCP returns as `structuredContent`.
    var structuredContent: [String: Any] {
        let body: [String: Any] = [
            "ok": succeeded,
            "outcome": reply.outcome.rawValue,
            "vpn": jsonOrNull(reply.vpn?.rawValue),
            "remote": jsonOrNull(reply.remote?.rawValue),
            "enabled": jsonOrNull(reply.enabled),
        ]
        return body
    }

    var jsonObject: [String: Any] {
        var body = structuredContent
        body["exitCode"] = Int(exitCode.rawValue)
        if !succeeded {
            body["error"] = ControlExitMap.message(for: reply.outcome)
            body["code"] = exitCode.meaning
        }
        return body
    }
}

/// JSON has a null; Swift's optional is not one. Keeping the conversion here
/// means a missing field is explicit (`null`) rather than silently absent, which
/// is what makes the snapshot diffable.
private func jsonOrNull<T>(_ value: T?) -> Any {
    guard let value else { return NSNull() }
    return value
}
